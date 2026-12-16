fn Box() -> i32 { 7 } fn main() { let b = Box::new(Box()); println!("{}", *b); }
