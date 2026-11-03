pub fn render_pdf(lines: &[String]) -> Vec<u8> {
    let pages: Vec<Vec<u8>> = if lines.is_empty() {
        vec![page_stream(&["Empty document".to_owned()])]
    } else {
        lines.chunks(48).map(page_stream).collect()
    };
    build_pdf(&pages)
}

fn page_stream(lines: &[String]) -> Vec<u8> {
    let mut body = String::from("BT\n/F1 10 Tf\n40 800 Td\n");
    for (index, line) in lines.iter().enumerate() {
        if index > 0 {
            body.push_str("0 -14 Td\n");
        }
        body.push('(');
        body.push_str(&escape_pdf(line));
        body.push_str(") Tj\n");
    }
    body.push_str("ET\n");
    body.into_bytes()
}

fn escape_pdf(text: &str) -> String {
    let mut escaped = String::new();
    for character in text.chars() {
        match character {
            '\\' | '(' | ')' => {
                escaped.push('\\');
                escaped.push(character);
            }
            value if value.is_ascii() && !value.is_control() => escaped.push(value),
            _ => escaped.push('?'),
        }
    }
    escaped
}

fn build_pdf(page_streams: &[Vec<u8>]) -> Vec<u8> {
    let mut objects: Vec<Vec<u8>> = Vec::new();
    let mut kids = String::new();
    let mut next_object = 4;
    let mut page_numbers = Vec::new();
    for _ in page_streams {
        page_numbers.push(next_object);
        kids.push_str(&format!("{next_object} 0 R "));
        next_object += 2;
    }
    objects.push(b"<< /Type /Catalog /Pages 2 0 R >>".to_vec());
    objects.push(
        format!(
            "<< /Type /Pages /Kids [{kids}] /Count {} >>",
            page_streams.len()
        )
        .into_bytes(),
    );
    objects.push(b"<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>".to_vec());
    for (index, stream) in page_streams.iter().enumerate() {
        let content_number = page_numbers[index] + 1;
        objects.push(
            format!(
                "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 595 842] /Contents {content_number} 0 R /Resources << /Font << /F1 3 0 R >> >> >>"
            )
            .into_bytes(),
        );
        let mut content = format!("<< /Length {} >>\nstream\n", stream.len()).into_bytes();
        content.extend_from_slice(stream);
        content.extend_from_slice(b"\nendstream");
        objects.push(content);
    }

    let mut output = Vec::new();
    output.extend_from_slice(b"%PDF-1.4\n");
    let mut offsets = Vec::new();
    for (index, object) in objects.iter().enumerate() {
        offsets.push(output.len());
        output.extend_from_slice(format!("{} 0 obj\n", index + 1).as_bytes());
        output.extend_from_slice(object);
        output.extend_from_slice(b"\nendobj\n");
    }
    let xref = output.len();
    output.extend_from_slice(format!("xref\n0 {}\n", objects.len() + 1).as_bytes());
    output.extend_from_slice(b"0000000000 65535 f \n");
    for offset in offsets {
        output.extend_from_slice(format!("{offset:010} 00000 n \n").as_bytes());
    }
    let trailer = format!(
        "trailer\n<< /Size {} /Root 1 0 R >>\nstartxref\n{xref}\n%%EOF\n",
        objects.len() + 1
    );
    output.extend_from_slice(trailer.as_bytes());
    output
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn pdf_contains_the_stored_amount() {
        let pdf = render_pdf(&[
            "Tax Invoice".to_owned(),
            "INV-1".to_owned(),
            "Total 100.000".to_owned(),
            "Zoom (Bahrain)".to_owned(),
        ]);
        let text = String::from_utf8_lossy(&pdf);
        assert!(text.starts_with("%PDF-1.4"));
        assert!(text.contains("INV-1"));
        assert!(text.contains("100.000"));
        assert!(text.contains("Zoom \\(Bahrain\\)"));
    }
}
