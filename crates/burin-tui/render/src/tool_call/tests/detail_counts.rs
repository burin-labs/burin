use super::*;

#[test]
fn opaque_details_do_not_fabricate_diff_counts_in_collapsed_rows() {
    for (name, target) in [
        ("look", "README.md"),
        ("run", "ls -la"),
        ("edit", "README.md"),
    ] {
        let mut view = ToolCallView::new(name, ToolStatus::Ok);
        view.input_preview = Some(target.into());
        view.detail_preview = Some(r#"{"recorded_tool_result":{"status":"ok"}}"#.into());
        for width in [80, 120] {
            let row = span_text(&collapsed_row(&view, &ascii(), width));
            assert!(row.contains(target), "{row}");
            assert!(
                !row.contains("+0"),
                "opaque detail is not a measured diff: {row}"
            );
            assert!(!row.contains("recorded_tool_result"), "{row}");
            let expanded = verbose_block(&view, &ascii(), width)
                .lines
                .iter()
                .map(span_text)
                .collect::<Vec<_>>()
                .join("\n");
            assert!(expanded.contains("recorded_tool_result"), "{expanded}");
        }
    }
}

#[test]
fn genuine_diffs_keep_their_line_counts_in_collapsed_rows() {
    let mut view = ToolCallView::new("edit", ToolStatus::Ok);
    view.input_preview = Some("README.md".into());
    view.detail_preview = Some("@@ -1 +1,2 @@\n-old\n+new\n+extra".into());
    for width in [80, 120] {
        let row = span_text(&collapsed_row(&view, &ascii(), width));
        assert!(row.contains("README.md"), "{row}");
        assert!(row.contains("+2 \u{2212}1"), "{row}");
    }
}
