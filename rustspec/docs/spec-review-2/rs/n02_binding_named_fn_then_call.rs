fn g() -> i32 { 1 }
enum E { V(i32) }
fn main() { let x = E::V(4); match x { E::V(g) => println!("{}", g()) } }
