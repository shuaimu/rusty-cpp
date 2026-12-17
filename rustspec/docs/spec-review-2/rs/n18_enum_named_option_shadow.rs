enum Option { Some(i32), Nothing }
fn main() { let x = Option::Some(3); match x { Option::Some(n) => println!("{}", n), Option::Nothing => {} } }
