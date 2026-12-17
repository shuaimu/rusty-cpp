enum E { V(i32), W }
fn main() { let x = E::W; match x { E::W() => {}, _ => {} } }
