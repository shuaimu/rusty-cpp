fn f(a: i32, b: i32) -> i32 { a * 10 + b }
fn main() { let mut x = 1; println!("{}", f(x, { x = 5; x })); }
