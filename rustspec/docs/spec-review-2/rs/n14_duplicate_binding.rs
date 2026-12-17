enum E { V(i32, i32) }
fn main() { let x = E::V(1, 2); match x { E::V(a, a) => {} } }
