enum E { A, B }
fn take(e: E) {}
fn main() { let x = E::A; take(x); match x { E::A => {}, E::B => {} } }
