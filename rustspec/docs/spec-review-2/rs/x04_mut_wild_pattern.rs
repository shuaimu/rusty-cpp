enum E { V(i32) }
fn main() { let x = E::V(1); match x { E::V(mut _) => {} } }
