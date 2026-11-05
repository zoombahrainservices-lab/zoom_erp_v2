use serde::Serialize;
use sqlx::PgPool;
use uuid::Uuid;

use crate::password::allows;

pub const UNASSIGNED_POLICY: &str = "Records without a vertical are company-level records, including everything recorded before verticals existed. Only members granted all verticals can see, change, or report on them.";
pub const ALLOCATION_POLICY: &str = "A receipt can only be allocated to invoices in the same vertical. An unassigned receipt can only be allocated to unassigned invoices. Moving money between verticals needs a journal by someone with access to both.";
pub const MASTER_DATA_POLICY: &str = "Accounts, tax codes, customers, suppliers, fiscal periods, and company details are shared by every vertical in the company. A document reference is allocated per workspace, vertical, and type. It does not grant access to another company or vertical.";
const COMPANY_NOTE: &str =
    "Complete company books: every vertical and every unassigned company-level record.";
const VERTICAL_NOTE: &str = "One vertical only. This is not a complete set of company statements: other verticals and unassigned company-level records are excluded.";
const UNASSIGNED_NOTE: &str = "Unassigned company-level records only. This is not a complete set of company statements: every vertical is excluded.";
const ASSIGNED_NOTE: &str = "Your assigned verticals only. Other verticals and unassigned company-level records are excluded.";

#[derive(Debug, Clone)]
pub struct Scope {
    pub company_id: Uuid,
    pub role: String,
    pub all_verticals: bool,
    pub verticals: Vec<Uuid>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum View {
    Company,
    Vertical(Uuid),
    Unassigned,
}

/// Rows pass when `ids` is `None`, the row's vertical is in `ids`, or
/// `unassigned` is set and the row has no vertical.
#[derive(Debug, Clone)]
pub struct RowFilter {
    pub ids: Option<Vec<Uuid>>,
    pub unassigned: bool,
}

#[derive(Debug, Clone, Serialize)]
pub struct ReportScope {
    pub kind: &'static str,
    pub vertical_id: Option<Uuid>,
    pub complete: bool,
    pub note: &'static str,
}

#[derive(Debug)]
pub enum AccessError {
    NotFound,
    Forbidden,
    Unavailable,
    InvalidView,
    CompanyWideRequired,
    VerticalRequired,
    VerticalUnavailable,
}

impl AccessError {
    pub fn code(&self) -> &'static str {
        match self {
            Self::NotFound => "not_found",
            Self::Forbidden => "forbidden",
            Self::Unavailable => "database_unavailable",
            Self::InvalidView => "invalid_vertical",
            Self::CompanyWideRequired => "company_wide_required",
            Self::VerticalRequired => "vertical_required",
            Self::VerticalUnavailable => "vertical_unavailable",
        }
    }

    pub fn message(&self) -> &'static str {
        match self {
            Self::NotFound => "That record was not found.",
            Self::Forbidden => "Your role does not allow this action.",
            Self::Unavailable => "The database is unavailable.",
            Self::InvalidView => "Choose a vertical from the list, or unassigned.",
            Self::CompanyWideRequired => {
                "Complete company books need access to all verticals. Choose one of your verticals instead."
            }
            Self::VerticalRequired => {
                "Choose one of your verticals. Unassigned company-level records need access to all verticals."
            }
            Self::VerticalUnavailable => {
                "That vertical is not active in this company or is not assigned to you."
            }
        }
    }
}

impl View {
    pub fn parse(value: Option<&str>) -> Result<Self, AccessError> {
        match value.map(str::trim) {
            None | Some("") | Some("all") => Ok(Self::Company),
            Some("unassigned") => Ok(Self::Unassigned),
            Some(text) => Uuid::parse_str(text)
                .map(Self::Vertical)
                .map_err(|_| AccessError::InvalidView),
        }
    }
}

impl RowFilter {
    pub fn everything() -> Self {
        Self {
            ids: None,
            unassigned: true,
        }
    }
}

impl Scope {
    pub fn can_see(&self, vertical: Option<Uuid>) -> bool {
        match vertical {
            _ if self.all_verticals => true,
            Some(id) => self.verticals.contains(&id),
            None => false,
        }
    }

    pub fn require_visible(&self, vertical: Option<Uuid>) -> Result<(), AccessError> {
        if self.can_see(vertical) {
            Ok(())
        } else {
            Err(AccessError::NotFound)
        }
    }

    /// Lists without a chosen vertical show every vertical the member can see.
    pub fn list_filter(&self, view: View) -> Result<RowFilter, AccessError> {
        match view {
            View::Company if self.all_verticals => Ok(RowFilter::everything()),
            View::Company => Ok(RowFilter {
                ids: Some(self.verticals.clone()),
                unassigned: false,
            }),
            View::Vertical(id) if self.can_see(Some(id)) => Ok(RowFilter {
                ids: Some(vec![id]),
                unassigned: false,
            }),
            View::Unassigned if self.all_verticals => Ok(RowFilter {
                ids: Some(Vec::new()),
                unassigned: true,
            }),
            View::Vertical(_) => Err(AccessError::VerticalUnavailable),
            View::Unassigned => Err(AccessError::VerticalRequired),
        }
    }

    pub fn list_scope(&self, view: View) -> ReportScope {
        match view {
            View::Company if self.all_verticals => company_scope(),
            View::Company => ReportScope {
                kind: "assigned_verticals",
                vertical_id: None,
                complete: false,
                note: ASSIGNED_NOTE,
            },
            View::Vertical(id) => vertical_scope(id),
            View::Unassigned => unassigned_scope(),
        }
    }

    /// Statements and ledger reports never present a partial view as the
    /// company's complete books.
    pub fn report_filter(&self, view: View) -> Result<(RowFilter, ReportScope), AccessError> {
        match view {
            View::Company if !self.all_verticals => Err(AccessError::CompanyWideRequired),
            _ => Ok((self.list_filter(view)?, self.list_scope(view))),
        }
    }

    pub async fn require_writable(
        &self,
        pool: &PgPool,
        vertical: Option<Uuid>,
    ) -> Result<(), AccessError> {
        let Some(id) = vertical else {
            return if self.all_verticals {
                Ok(())
            } else {
                Err(AccessError::VerticalRequired)
            };
        };
        if !self.can_see(Some(id)) {
            return Err(AccessError::VerticalUnavailable);
        }
        let active = sqlx::query_scalar::<_, bool>(
            "SELECT EXISTS (
                SELECT 1 FROM business_verticals
                WHERE id = $1 AND company_id = $2 AND active
             )",
        )
        .bind(id)
        .bind(self.company_id)
        .fetch_one(pool)
        .await
        .map_err(unavailable)?;
        if active {
            Ok(())
        } else {
            Err(AccessError::VerticalUnavailable)
        }
    }
}

fn company_scope() -> ReportScope {
    ReportScope {
        kind: "company",
        vertical_id: None,
        complete: true,
        note: COMPANY_NOTE,
    }
}

fn vertical_scope(id: Uuid) -> ReportScope {
    ReportScope {
        kind: "vertical",
        vertical_id: Some(id),
        complete: false,
        note: VERTICAL_NOTE,
    }
}

fn unassigned_scope() -> ReportScope {
    ReportScope {
        kind: "unassigned",
        vertical_id: None,
        complete: false,
        note: UNASSIGNED_NOTE,
    }
}

/// Loads the member's current role and vertical grants on every request, so
/// a changed or revoked membership applies to the next request.
pub async fn scope(
    pool: &PgPool,
    user_id: Uuid,
    company_id: Uuid,
    permission: &str,
) -> Result<Scope, AccessError> {
    let row = sqlx::query_as::<_, (String, bool, Vec<Uuid>)>(
        "SELECT memberships.role, memberships.all_verticals,
                ARRAY(
                    SELECT grants.vertical_id FROM membership_verticals grants
                    WHERE grants.user_id = memberships.user_id
                      AND grants.company_id = memberships.company_id
                    ORDER BY grants.vertical_id
                )
         FROM company_memberships memberships
         WHERE memberships.user_id = $1 AND memberships.company_id = $2",
    )
    .bind(user_id)
    .bind(company_id)
    .fetch_optional(pool)
    .await
    .map_err(unavailable)?
    .ok_or(AccessError::NotFound)?;
    if !allows(&row.0, permission) {
        return Err(AccessError::Forbidden);
    }
    Ok(Scope {
        company_id,
        role: row.0,
        all_verticals: row.1,
        verticals: row.2,
    })
}

#[derive(Debug, Clone, Serialize, sqlx::FromRow)]
pub struct Vertical {
    pub id: Uuid,
    pub code: String,
    pub name: String,
    pub active: bool,
}

/// Verticals the member may choose. Members without all-vertical access only
/// see the verticals granted to them.
pub async fn visible_verticals(pool: &PgPool, scope: &Scope) -> Result<Vec<Vertical>, AccessError> {
    sqlx::query_as::<_, Vertical>(
        "SELECT id, code, name, active FROM business_verticals
         WHERE company_id = $1 AND ($2 OR id = ANY($3))
         ORDER BY lower(code), id",
    )
    .bind(scope.company_id)
    .bind(scope.all_verticals)
    .bind(&scope.verticals)
    .fetch_all(pool)
    .await
    .map_err(unavailable)
}

fn unavailable(_error: sqlx::Error) -> AccessError {
    tracing::warn!("database request failed");
    AccessError::Unavailable
}

#[cfg(test)]
mod tests {
    use super::*;

    fn member(all: bool, verticals: Vec<Uuid>) -> Scope {
        Scope {
            company_id: Uuid::nil(),
            role: "accountant".to_owned(),
            all_verticals: all,
            verticals,
        }
    }

    #[test]
    fn selected_members_never_see_unassigned_or_other_verticals() {
        let mine = Uuid::from_u128(1);
        let other = Uuid::from_u128(2);
        let scope = member(false, vec![mine]);
        assert!(scope.can_see(Some(mine)));
        assert!(!scope.can_see(Some(other)));
        assert!(!scope.can_see(None));
        let filter = scope.list_filter(View::Company).unwrap();
        assert_eq!(filter.ids, Some(vec![mine]));
        assert!(!filter.unassigned);
        assert!(scope.list_filter(View::Vertical(other)).is_err());
        assert!(scope.list_filter(View::Unassigned).is_err());
    }

    #[test]
    fn complete_books_need_all_verticals() {
        let mine = Uuid::from_u128(1);
        let scope = member(false, vec![mine]);
        assert!(matches!(
            scope.report_filter(View::Company),
            Err(AccessError::CompanyWideRequired)
        ));
        let (_, label) = scope.report_filter(View::Vertical(mine)).unwrap();
        assert!(!label.complete);
        let everyone = member(true, Vec::new());
        let (filter, label) = everyone.report_filter(View::Company).unwrap();
        assert!(filter.ids.is_none());
        assert!(label.complete);
        let (filter, label) = everyone.report_filter(View::Unassigned).unwrap();
        assert_eq!(filter.ids, Some(Vec::new()));
        assert!(filter.unassigned);
        assert!(!label.complete);
    }

    #[test]
    fn views_parse_strictly() {
        assert_eq!(View::parse(None).unwrap(), View::Company);
        assert_eq!(View::parse(Some("unassigned")).unwrap(), View::Unassigned);
        assert!(View::parse(Some("REA")).is_err());
    }
}
