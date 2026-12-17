fn f(n: i32) -> i32 { println!("{}", 100 + n); n }
fn main() { for i in f(1)..f(3) { println!("{}", i); } }
