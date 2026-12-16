fn main() { let mut x = 1; let y = x + { x = 5; x }; println!("{}", y); println!("{}", x); }
