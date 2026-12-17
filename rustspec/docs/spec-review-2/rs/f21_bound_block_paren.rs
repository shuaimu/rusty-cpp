fn main() { let mut x = 1; for i in x..({ x = 5; x }) { println!("{}", i); } println!("{}", x); }
