fn main() { let mut b = Box::new(1); *b = { b = Box::new(2); 3 }; println!("{}", *b); }
