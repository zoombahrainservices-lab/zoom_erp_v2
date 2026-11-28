//! Expense category labels read from an import file.
//!
//! An explicit Excel category wins. A blank cell can use the linked project's
//! category. A label that is not a single active category stays in review until
//! staff choose one, approve a new one, or leave it blank. That choice is saved
//! for the company and reused on the next expense import.

use serde_json::{Map, Value, json};
use sqlx::{PgPool, Postgres, Transaction};
use uuid::Uuid;

use crate::ledger::LedgerError;
use crate::purchases;

pub(crate) fn display_label(value: &str) -> String {
    value.split_whitespace().collect::<Vec<_>>().join(" ")
}

pub(crate) fn category_key(value: &str) -> String {
    display_label(value).to_lowercase()
}

fn renamed_category(key: &str) -> Option<&'static str> {
    match key {
        "edamah" => Some("edama"),
        "other exp" => Some("other expenses"),
        "bis" => Some("bic"),
        _ => None,
    }
}

fn suggested_categories(key: &str, categories: &[NamedCategory]) -> Vec<(Uuid, String)> {
    let words: Vec<&str> = key.split_whitespace().collect();
    if words.len() < 2 {
        return Vec::new();
    }
    let prefix = format!("{} {}", words[0], words[1]);
    categories
        .iter()
        .filter(|category| {
            category.active
                && category.key != key
                && (category.key.starts_with(&prefix) || key.starts_with(&category.key))
        })
        .map(|category| (category.id, category.name.clone()))
        .collect()
}

struct NamedCategory {
    id: Uuid,
    name: String,
    key: String,
    active: bool,
}

struct SavedAlias {
    key: String,
    category_id: Option<Uuid>,
    category_name: Option<String>,
    active: bool,
    explicit_blank: bool,
}

pub(crate) enum LabelClass {
    Empty,
    Resolved {
        category_id: Option<Uuid>,
        name: String,
        source: &'static str,
    },
    Review {
        label: String,
        status: &'static str,
        matches: Vec<(Uuid, String)>,
        message: String,
    },
}

fn classify_label(raw: &str, categories: &[NamedCategory], aliases: &[SavedAlias]) -> LabelClass {
    let key = category_key(raw);
    let label = display_label(raw);
    if key.is_empty() {
        return LabelClass::Empty;
    }
    if let Some(alias) = aliases.iter().find(|alias| alias.key == key) {
        if alias.explicit_blank {
            return LabelClass::Resolved {
                category_id: None,
                name: String::new(),
                source: "blank",
            };
        }
        if alias.active {
            if let (Some(id), Some(name)) = (alias.category_id, alias.category_name.clone()) {
                return LabelClass::Resolved {
                    category_id: Some(id),
                    name,
                    source: "alias",
                };
            }
        }
        return LabelClass::Review {
            label: label.clone(),
            status: "archived",
            matches: Vec::new(),
            message: format!(
                "The saved category for {label} is archived. Choose an active category, or leave it blank."
            ),
        };
    }
    let matches: Vec<&NamedCategory> = categories
        .iter()
        .filter(|category| category.active && category.key == key)
        .collect();
    if matches.is_empty() {
        if let Some(renamed) = renamed_category(&key) {
            let kept: Vec<&NamedCategory> = categories
                .iter()
                .filter(|category| category.active && category.key == renamed)
                .collect();
            if let [one] = kept.as_slice() {
                return LabelClass::Resolved {
                    category_id: Some(one.id),
                    name: one.name.clone(),
                    source: "renamed",
                };
            }
        }
    }
    match matches.as_slice() {
        [one] => LabelClass::Resolved {
            category_id: Some(one.id),
            name: one.name.clone(),
            source: "name",
        },
        [] => {
            let matches = suggested_categories(&key, categories);
            LabelClass::Review {
                label: label.clone(),
                status: "unmatched",
                matches,
                message: format!(
                    "{label} is not an expense category in this company. It was not left blank, and a project category was not used in its place."
                ),
            }
        }
        many => {
            let listed = many
                .iter()
                .map(|category| (category.id, category.name.clone()))
                .collect::<Vec<_>>();
            let names = listed
                .iter()
                .map(|(_, name)| name.as_str())
                .collect::<Vec<_>>()
                .join(", ");
            let message = format!(
                "{label} matches more than one expense category ({names}). Choose one, or leave it blank."
            );
            LabelClass::Review {
                label,
                status: "ambiguous",
                matches: listed,
                message,
            }
        }
    }
}

pub(crate) struct CategoryPreview {
    pub excel: String,
    pub zoom: String,
    pub source: String,
    pub label: String,
    pub status: String,
    pub category_id: Option<Uuid>,
    pub message: Option<String>,
    pub matches: Vec<(Uuid, String)>,
}

impl CategoryPreview {
    pub(crate) fn json(&self) -> Value {
        json!({
            "excel_category": self.excel,
            "zoom_category": self.zoom,
            "category_source": self.source,
            "category_label": self.label,
            "category_status": self.status,
            "category_matches": self.matches.iter().map(|(id, name)| json!({
                "id": id,
                "name": name
            })).collect::<Vec<_>>()
        })
    }
}

pub(crate) async fn preview_expense_category(
    pool: &PgPool,
    company_id: Uuid,
    fields: &Map<String, Value>,
    lines: &[Value],
) -> Result<CategoryPreview, LedgerError> {
    let categories = load_categories(pool, company_id).await?;
    let aliases = load_aliases(pool, company_id).await?;
    let header = text_of(fields, "expense_category");
    if category_key(&header).is_empty() {
        if let LineLabels::Several(labels) = line_labels(lines) {
            let listed = labels.join(", ");
            return Ok(CategoryPreview {
                excel: listed.clone(),
                zoom: String::new(),
                source: "ambiguous".to_owned(),
                label: listed.clone(),
                status: "ambiguous".to_owned(),
                category_id: None,
                message: Some(format!(
                    "The item rows name more than one category ({listed}). Choose one, or leave it blank. A project category was not used in their place."
                )),
                matches: Vec::new(),
            });
        }
    }
    let raw = if category_key(&header).is_empty() {
        match line_labels(lines) {
            LineLabels::One(label) => label,
            _ => String::new(),
        }
    } else {
        header
    };
    let class = classify_label(&raw, &categories, &aliases);
    let preview = match class {
        LabelClass::Empty => {
            let project = project_label(fields, lines);
            if project.is_empty() {
                blank_preview("")
            } else {
                match project_default(pool, company_id, &project).await? {
                    Some((id, name)) => CategoryPreview {
                        excel: String::new(),
                        zoom: name,
                        source: "project".to_owned(),
                        label: String::new(),
                        status: "project".to_owned(),
                        category_id: Some(id),
                        message: None,
                        matches: Vec::new(),
                    },
                    None => blank_preview(""),
                }
            }
        }
        LabelClass::Resolved {
            category_id,
            name,
            source,
        } => CategoryPreview {
            excel: display_label(&raw),
            zoom: name,
            source: source.to_owned(),
            label: display_label(&raw),
            status: source.to_owned(),
            category_id,
            message: None,
            matches: Vec::new(),
        },
        LabelClass::Review {
            label,
            status,
            matches,
            message,
        } => CategoryPreview {
            excel: label.clone(),
            zoom: String::new(),
            source: status.to_owned(),
            label,
            status: status.to_owned(),
            category_id: None,
            message: Some(message),
            matches,
        },
    };
    Ok(preview)
}

pub(crate) async fn draft_category(
    pool: &PgPool,
    company_id: Uuid,
    fields: &Map<String, Value>,
    lines: &[Value],
) -> Result<Option<Uuid>, String> {
    let preview = preview_expense_category(pool, company_id, fields, lines)
        .await
        .map_err(|_| "The expense category could not be read.".to_owned())?;
    if preview.message.is_some() {
        return Ok(None);
    }
    Ok(preview.category_id)
}

enum LineLabels {
    None,
    One(String),
    Several(Vec<String>),
}

fn line_labels(lines: &[Value]) -> LineLabels {
    let mut labels = Vec::new();
    for line in lines {
        let Some(line) = line.as_object() else {
            continue;
        };
        let label = display_label(&text_of(line, "expense_category"));
        if label.is_empty() {
            continue;
        }
        let key = category_key(&label);
        if labels
            .iter()
            .any(|existing: &String| category_key(existing) == key)
        {
            continue;
        }
        labels.push(label);
    }
    match labels.len() {
        0 => LineLabels::None,
        1 => LineLabels::One(labels.remove(0)),
        _ => LineLabels::Several(labels),
    }
}

fn blank_preview(excel: &str) -> CategoryPreview {
    CategoryPreview {
        excel: excel.to_owned(),
        zoom: String::new(),
        source: "none".to_owned(),
        label: excel.to_owned(),
        status: "none".to_owned(),
        category_id: None,
        message: None,
        matches: Vec::new(),
    }
}

pub(crate) fn accumulate_review(
    groups: &mut std::collections::BTreeMap<String, Value>,
    calculated: &Value,
    rows: i64,
) {
    let status = calculated
        .get("category_status")
        .and_then(Value::as_str)
        .unwrap_or("");
    if !matches!(status, "unmatched" | "ambiguous" | "archived") {
        return;
    }
    let label = calculated
        .get("category_label")
        .and_then(Value::as_str)
        .unwrap_or("");
    let key = category_key(label);
    if key.is_empty() {
        return;
    }
    let rows = rows.max(1);
    if let Some(existing) = groups.get_mut(&key) {
        let count = existing.get("rows").and_then(Value::as_i64).unwrap_or(0);
        if let Some(object) = existing.as_object_mut() {
            object.insert("rows".to_owned(), json!(count + rows));
        }
        return;
    }
    groups.insert(
        key,
        json!({
            "label": label,
            "rows": rows,
            "status": status,
            "matches": calculated.get("category_matches").cloned().unwrap_or(json!([]))
        }),
    );
}

pub(crate) async fn unknown_file_groups(
    pool: &PgPool,
    company_id: Uuid,
    rows: &[(String, usize)],
) -> Result<Vec<Value>, LedgerError> {
    let categories = load_categories(pool, company_id).await?;
    let aliases = load_aliases(pool, company_id).await?;
    let mut groups = Vec::new();
    for (label, count) in rows {
        let LabelClass::Review {
            label,
            status,
            matches,
            ..
        } = classify_label(label, &categories, &aliases)
        else {
            continue;
        };
        groups.push(json!({
            "label": label,
            "rows": count,
            "status": status,
            "matches": matches.into_iter().map(|(id, name)| json!({
                "id": id,
                "name": name
            })).collect::<Vec<_>>()
        }));
    }
    Ok(groups)
}

pub(crate) async fn active_category_choices(
    pool: &PgPool,
    company_id: Uuid,
) -> Result<Value, LedgerError> {
    let rows = sqlx::query_as::<_, (Uuid, String)>(
        "SELECT id, name FROM expense_categories
         WHERE company_id = $1 AND active
         ORDER BY lower(name), id",
    )
    .bind(company_id)
    .fetch_all(pool)
    .await
    .map_err(|_| LedgerError::Unavailable)?;
    Ok(Value::Array(
        rows.into_iter()
            .map(|(id, name)| json!({ "id": id, "name": name }))
            .collect(),
    ))
}

pub(crate) async fn alias_snapshot(pool: &PgPool, company_id: Uuid) -> Result<Value, LedgerError> {
    let rows = sqlx::query_as::<_, (String, Option<Uuid>, bool)>(
        "SELECT source_label, category_id, explicit_blank
         FROM expense_import_category_aliases
         WHERE company_id = $1
         ORDER BY lower(source_label), label_key",
    )
    .bind(company_id)
    .fetch_all(pool)
    .await
    .map_err(|_| LedgerError::Unavailable)?;
    Ok(Value::Array(
        rows.into_iter()
            .map(|(label, category_id, blank)| {
                json!({
                    "label": label,
                    "category_id": category_id,
                    "blank": blank
                })
            })
            .collect(),
    ))
}

pub(crate) struct CategoryDecision {
    pub label: String,
    pub choice: String,
    pub category_id: Option<Uuid>,
    pub name: Option<String>,
}

pub(crate) enum DecisionError {
    Unavailable,
    Invalid(&'static str, String),
    Forbidden(&'static str, String),
}

pub(crate) async fn save_decisions(
    pool: &PgPool,
    company_id: Uuid,
    actor: Uuid,
    decisions: &[CategoryDecision],
) -> Result<(), DecisionError> {
    if decisions.is_empty() {
        return Err(DecisionError::Invalid(
            "expense_category",
            "Choose a category, approve a new one, or leave the label blank.".to_owned(),
        ));
    }
    let mut resolved = Vec::new();
    for decision in decisions {
        resolved.push(resolve_decision(pool, company_id, actor, decision).await?);
    }
    let mut tx = pool.begin().await.map_err(|_| DecisionError::Unavailable)?;
    for (key, label, category_id, explicit_blank) in &resolved {
        sqlx::query(
            "INSERT INTO expense_import_category_aliases (
                company_id, label_key, source_label, category_id, explicit_blank
             ) VALUES ($1, $2, $3, $4, $5)
             ON CONFLICT (company_id, label_key) DO UPDATE SET
                source_label = EXCLUDED.source_label,
                category_id = EXCLUDED.category_id,
                explicit_blank = EXCLUDED.explicit_blank,
                updated_at = now()",
        )
        .bind(company_id)
        .bind(key)
        .bind(label)
        .bind(category_id)
        .bind(explicit_blank)
        .execute(&mut *tx)
        .await
        .map_err(|_| DecisionError::Unavailable)?;
    }
    copy_aliases_into_profiles(&mut tx, company_id).await?;
    tx.commit().await.map_err(|_| DecisionError::Unavailable)?;
    Ok(())
}

async fn resolve_decision(
    pool: &PgPool,
    company_id: Uuid,
    actor: Uuid,
    decision: &CategoryDecision,
) -> Result<(String, String, Option<Uuid>, bool), DecisionError> {
    let label = display_label(&decision.label);
    let key = category_key(&label);
    if key.is_empty() || key.chars().count() > 80 {
        return Err(DecisionError::Invalid(
            "expense_category",
            "Enter a category label of 80 characters or fewer.".to_owned(),
        ));
    }
    match decision.choice.as_str() {
        "blank" => Ok((key, label, None, true)),
        "existing" => {
            let Some(category_id) = decision.category_id else {
                return Err(DecisionError::Invalid(
                    "expense_category",
                    "Choose an existing category.".to_owned(),
                ));
            };
            require_active_category(pool, company_id, category_id).await?;
            Ok((key, label, Some(category_id), false))
        }
        "create" => {
            if crate::access::scope(pool, actor, company_id, "write_journals")
                .await
                .is_err()
            {
                return Err(DecisionError::Forbidden(
                    "expense_category",
                    "Creating a category needs permission to change the books. Choose an existing category, or leave the label blank."
                        .to_owned(),
                ));
            }
            let name = display_label(decision.name.as_deref().unwrap_or(&label));
            let category_id = ensure_category(pool, company_id, &name).await?;
            Ok((key, label, Some(category_id), false))
        }
        _ => Err(DecisionError::Invalid(
            "expense_category",
            "Choose an existing category, approve a new one, or leave the label blank.".to_owned(),
        )),
    }
}

async fn require_active_category(
    pool: &PgPool,
    company_id: Uuid,
    category_id: Uuid,
) -> Result<(), DecisionError> {
    let active = sqlx::query_scalar::<_, bool>(
        "SELECT active FROM expense_categories WHERE id = $1 AND company_id = $2",
    )
    .bind(category_id)
    .bind(company_id)
    .fetch_optional(pool)
    .await
    .map_err(|_| DecisionError::Unavailable)?;
    match active {
        Some(true) => Ok(()),
        Some(false) => Err(DecisionError::Invalid(
            "expense_category",
            "This category is archived. Choose an active category.".to_owned(),
        )),
        None => Err(DecisionError::Invalid(
            "expense_category",
            "Choose a category that belongs to this company.".to_owned(),
        )),
    }
}

async fn ensure_category(
    pool: &PgPool,
    company_id: Uuid,
    name: &str,
) -> Result<Uuid, DecisionError> {
    let name = display_label(name);
    if name.is_empty() || name.chars().count() > 80 {
        return Err(DecisionError::Invalid(
            "category_name",
            "Enter a category name of 80 characters or fewer.".to_owned(),
        ));
    }
    let found = categories_for_key(pool, company_id, &name).await?;
    let active = found
        .iter()
        .filter(|(_, active)| *active)
        .map(|(id, _)| *id)
        .collect::<Vec<_>>();
    match active.as_slice() {
        [id] => return Ok(*id),
        [_, ..] => {
            return Err(DecisionError::Invalid(
                "expense_category",
                "More than one category has this name. Choose one.".to_owned(),
            ));
        }
        [] if found.iter().any(|(_, active)| !active) => {
            return Err(DecisionError::Invalid(
                "expense_category",
                "This category is archived. Restore it, or choose another name.".to_owned(),
            ));
        }
        [] => {}
    }
    match purchases::create_expense_category(pool, company_id, &name, None).await {
        Ok(category) => Ok(category.id),
        Err(LedgerError::Field {
            code: "category_name",
            ..
        }) => {
            let again = categories_for_key(pool, company_id, &name).await?;
            match again.iter().find(|(_, active)| *active) {
                Some((id, _)) => Ok(*id),
                None => Err(DecisionError::Invalid(
                    "category_name",
                    "A category with this name already exists.".to_owned(),
                )),
            }
        }
        Err(LedgerError::Unavailable) => Err(DecisionError::Unavailable),
        Err(LedgerError::Field { code, message, .. }) => {
            Err(DecisionError::Invalid(code, message.to_owned()))
        }
        Err(_) => Err(DecisionError::Unavailable),
    }
}

async fn categories_for_key(
    pool: &PgPool,
    company_id: Uuid,
    name: &str,
) -> Result<Vec<(Uuid, bool)>, DecisionError> {
    sqlx::query_as::<_, (Uuid, bool)>(
        "SELECT id, active FROM expense_categories
         WHERE company_id = $1
           AND lower(regexp_replace(btrim(name), '\\s+', ' ', 'g')) = lower($2)",
    )
    .bind(company_id)
    .bind(name)
    .fetch_all(pool)
    .await
    .map_err(|_| DecisionError::Unavailable)
}

async fn copy_aliases_into_profiles(
    tx: &mut Transaction<'_, Postgres>,
    company_id: Uuid,
) -> Result<(), DecisionError> {
    sqlx::query(
        "UPDATE import_mapping_profiles
         SET mapping = jsonb_set(
             CASE WHEN jsonb_typeof(mapping) = 'object' THEN mapping ELSE '{}'::jsonb END,
             '{category_aliases}',
             COALESCE((
                 SELECT jsonb_agg(jsonb_build_object(
                     'label', source_label,
                     'category_id', category_id,
                     'blank', explicit_blank
                 ) ORDER BY lower(source_label))
                 FROM expense_import_category_aliases
                 WHERE company_id = $1
             ), '[]'::jsonb),
             true
         )
         WHERE company_id = $1 AND import_type = 'expenses'",
    )
    .bind(company_id)
    .execute(&mut **tx)
    .await
    .map_err(|_| DecisionError::Unavailable)?;
    Ok(())
}

async fn load_categories(
    pool: &PgPool,
    company_id: Uuid,
) -> Result<Vec<NamedCategory>, LedgerError> {
    let rows = sqlx::query_as::<_, (Uuid, String, bool)>(
        "SELECT id, name, active FROM expense_categories WHERE company_id = $1",
    )
    .bind(company_id)
    .fetch_all(pool)
    .await
    .map_err(|_| LedgerError::Unavailable)?;
    Ok(rows
        .into_iter()
        .map(|(id, name, active)| NamedCategory {
            key: category_key(&name),
            id,
            name,
            active,
        })
        .collect())
}

async fn load_aliases(pool: &PgPool, company_id: Uuid) -> Result<Vec<SavedAlias>, LedgerError> {
    let rows = sqlx::query_as::<_, (String, Option<Uuid>, bool, Option<String>, Option<bool>)>(
        "SELECT aliases.label_key, aliases.category_id, aliases.explicit_blank,
                categories.name, categories.active
         FROM expense_import_category_aliases AS aliases
         LEFT JOIN expense_categories AS categories
           ON categories.company_id = aliases.company_id
          AND categories.id = aliases.category_id
         WHERE aliases.company_id = $1",
    )
    .bind(company_id)
    .fetch_all(pool)
    .await
    .map_err(|_| LedgerError::Unavailable)?;
    Ok(rows
        .into_iter()
        .map(
            |(key, category_id, explicit_blank, category_name, active)| SavedAlias {
                key,
                category_id,
                category_name,
                active: active.unwrap_or(false),
                explicit_blank,
            },
        )
        .collect())
}

async fn project_default(
    pool: &PgPool,
    company_id: Uuid,
    label: &str,
) -> Result<Option<(Uuid, String)>, LedgerError> {
    let label = display_label(label);
    if label.is_empty() {
        return Ok(None);
    }
    let rows = sqlx::query_as::<_, (Uuid, String)>(
        "SELECT categories.id, categories.name
         FROM business_job_matches($1, $2) AS matches
         JOIN jobs ON jobs.id = matches.id AND jobs.company_id = $1
         JOIN expense_categories AS categories
           ON categories.id = jobs.default_expense_category_id
          AND categories.company_id = jobs.company_id
          AND categories.active",
    )
    .bind(company_id)
    .bind(&label)
    .fetch_all(pool)
    .await
    .map_err(|_| LedgerError::Unavailable)?;
    let mut chosen: Vec<(Uuid, String)> = Vec::new();
    for row in rows {
        if chosen.iter().any(|(id, _)| *id == row.0) {
            continue;
        }
        chosen.push(row);
    }
    if chosen.len() == 1 {
        Ok(chosen.pop())
    } else {
        Ok(None)
    }
}

fn project_label(fields: &Map<String, Value>, lines: &[Value]) -> String {
    let header = text_of(fields, "project");
    if !header.is_empty() {
        return header;
    }
    let mut found = Vec::new();
    for line in lines {
        let Some(line) = line.as_object() else {
            continue;
        };
        let value = text_of(line, "project");
        if value.is_empty() {
            continue;
        }
        if found
            .iter()
            .any(|existing: &String| existing.eq_ignore_ascii_case(&value))
        {
            continue;
        }
        found.push(value);
    }
    if found.len() == 1 {
        found.pop().unwrap_or_default()
    } else {
        String::new()
    }
}

fn text_of(fields: &Map<String, Value>, key: &str) -> String {
    fields
        .get(key)
        .and_then(Value::as_str)
        .unwrap_or("")
        .trim()
        .to_owned()
}

#[cfg(test)]
mod tests {
    use super::{LabelClass, NamedCategory, SavedAlias, classify_label, display_label};

    fn category(name: &str) -> NamedCategory {
        NamedCategory {
            id: uuid::Uuid::nil(),
            name: name.to_owned(),
            key: super::category_key(name),
            active: true,
        }
    }

    #[test]
    fn a_unique_active_name_matches_after_spacing_and_case() {
        let categories = [category("Batelco"), category("Warehouse Rent")];
        let class = classify_label("  batelco  ", &categories, &[]);
        match class {
            LabelClass::Resolved { name, source, .. } => {
                assert_eq!(name, "Batelco");
                assert_eq!(source, "name");
            }
            _ => panic!("expected a name match"),
        }
        let spaced = classify_label("Warehouse  Rent", &categories, &[]);
        match spaced {
            LabelClass::Resolved { name, source, .. } => {
                assert_eq!(name, "Warehouse Rent");
                assert_eq!(source, "name");
            }
            _ => panic!("expected warehouse rent"),
        }
    }

    #[test]
    fn a_renamed_category_uses_the_kept_name() {
        let categories = [
            category("EDAMA"),
            category("Other Expenses"),
            category("BIC"),
        ];
        for (label, kept) in [
            ("EDAMAH", "EDAMA"),
            ("Other Exp", "Other Expenses"),
            ("BIS", "BIC"),
        ] {
            match classify_label(label, &categories, &[]) {
                LabelClass::Resolved { name, source, .. } => {
                    assert_eq!(name, kept);
                    assert_eq!(source, "renamed");
                }
                _ => panic!("{label} should use {kept}"),
            }
        }
        match classify_label(
            "MARTIAL OFFICE PETTY CASH",
            &[category("Martial Office Rent")],
            &[],
        ) {
            LabelClass::Review {
                matches, status, ..
            } => {
                assert_eq!(status, "unmatched");
                assert_eq!(matches.len(), 1);
                assert_eq!(matches[0].1, "Martial Office Rent");
            }
            _ => panic!("petty cash is not rent"),
        }
    }

    #[test]
    fn a_saved_alias_and_an_explicit_blank_are_not_guessed() {
        let batelco = category("Batelco");
        let alias = SavedAlias {
            key: "battelco".to_owned(),
            category_id: Some(batelco.id),
            category_name: Some("Batelco".to_owned()),
            active: true,
            explicit_blank: false,
        };
        let class = classify_label("Battelco", &[batelco], &[alias]);
        match class {
            LabelClass::Resolved { name, source, .. } => {
                assert_eq!(name, "Batelco");
                assert_eq!(source, "alias");
            }
            _ => panic!("expected the saved alias"),
        }
        let blank = SavedAlias {
            key: "mystery levy".to_owned(),
            category_id: None,
            category_name: None,
            active: false,
            explicit_blank: true,
        };
        let left = classify_label("Mystery Levy", &[], &[blank]);
        match left {
            LabelClass::Resolved {
                category_id: None,
                source: "blank",
                ..
            } => {}
            _ => panic!("an explicit blank stays blank"),
        }
        assert_eq!(display_label("  Warehouse   Rent "), "Warehouse Rent");
    }

    #[test]
    fn an_unknown_or_ambiguous_label_stays_in_review() {
        let mut first = category("Site Rent");
        let mut second = category("Site  Rent");
        first.id = uuid::Uuid::from_u128(1);
        second.id = uuid::Uuid::from_u128(2);
        second.key = super::category_key("Site Rent");
        let class = classify_label("Site Rent", &[first, second], &[]);
        match class {
            LabelClass::Review {
                status, matches, ..
            } => {
                assert_eq!(status, "ambiguous");
                assert_eq!(matches.len(), 2);
            }
            _ => panic!("expected an ambiguous label"),
        }
        match classify_label("Mystery Levy", &[], &[]) {
            LabelClass::Review { status, .. } => assert_eq!(status, "unmatched"),
            _ => panic!("expected an unmatched label"),
        }
        assert!(matches!(classify_label("   ", &[], &[]), LabelClass::Empty));
    }

    #[test]
    fn item_categories_agree_or_stay_unresolved() {
        let agreed = super::line_labels(&[
            serde_json::json!({"expense_category": "Warehouse  Rent"}),
            serde_json::json!({"expense_category": "warehouse rent"}),
        ]);
        match agreed {
            super::LineLabels::One(label) => assert_eq!(label, "Warehouse Rent"),
            _ => panic!("expected one category"),
        }
        let mixed = super::line_labels(&[
            serde_json::json!({"expense_category": "Batelco"}),
            serde_json::json!({"expense_category": "Warehouse Rent"}),
        ]);
        match mixed {
            super::LineLabels::Several(labels) => assert_eq!(labels.len(), 2),
            _ => panic!("expected two categories"),
        }
        assert!(matches!(
            super::line_labels(&[serde_json::json!({"expense_category": "  "})]),
            super::LineLabels::None
        ));
    }
}
