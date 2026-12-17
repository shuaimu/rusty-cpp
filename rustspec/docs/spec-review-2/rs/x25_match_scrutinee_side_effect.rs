fn f() -> i32 { println!("{}", 1); 2 }
fn main() { match f() { 2 => println!("{}", 3), _ => println!("{}", 4) } }
