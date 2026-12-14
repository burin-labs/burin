use unicode_segmentation::{GraphemeCursor,GraphemeIncomplete,UnicodeSegmentation};
#[test]
fn test_grapheme_cursor_ris_count_across_chunks() {
    use GraphemeIncomplete::*;

    let chunk0 = "a"; // 1 byte
    let chunk1 = "\u{1f1e6}"; // 4 bytes
    let chunk2 = "\u{1f1e6}"; // 4 bytes
    let full_len = chunk0.len() + chunk1.len() + chunk2.len(); // 9
    let chunk1_start = chunk0.len();
    let chunk2_start = chunk0.len() + chunk1.len();

    let mut c = GraphemeCursor::new(0, full_len, true);
    assert_eq!(c.next_boundary(chunk0, 0), Err(NextChunk));
    assert_eq!(c.next_boundary(chunk1, chunk1_start), Ok(Some(1)));
    assert_eq!(c.next_boundary(chunk1, chunk1_start), Err(NextChunk));
    assert_eq!(c.next_boundary(chunk2, chunk2_start), Ok(Some(9)));
    assert_eq!(c.next_boundary(chunk2, chunk2_start), Ok(None));
}

#[test] fn unchanged_flags() {let s="🇦🇧🇨🇩🇪";assert_eq!(s.graphemes(true).collect::<Vec<_>>(),vec!["🇦🇧","🇨🇩","🇪"]);}
