// Comment
use std::collections::HashMap;

/// Doc comment
#[derive(Debug, Clone)]
pub struct Piece<'a> {
    offset: usize,
    text: &'a str,
}

impl<'a> Piece<'a> {
    pub fn new(offset: usize) -> Self {
        let mut map: HashMap<u32, String> = HashMap::new();
        map.insert(1, "one".to_string());
        println!("{} {}", offset, 0x1F);
        Self { offset, text: "" }
    }
}

const MAX: u64 = 1_000;
