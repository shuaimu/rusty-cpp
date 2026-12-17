enum E { Box(i32) }
fn main() { let x = E::Box(3); let b = Box::new(4); match x { E::Box(n) => println!("{}", n + *b) } }
