struct S {}
enum E { V(i32) }
fn main() { let x = E::V(4); match x { E::V(S) => println!("{}", S) } }
