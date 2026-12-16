fn main() { let mut x = 1; let y = x < { x = 0; x }; println!("{}", y); }
