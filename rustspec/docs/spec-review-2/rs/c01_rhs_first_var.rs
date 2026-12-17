fn main() { let mut x = 1; x += { x = 10; 5 }; println!("{}", x); }
