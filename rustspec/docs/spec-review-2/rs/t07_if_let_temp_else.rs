struct D { id: i32 }
impl Drop for D { fn drop(&mut self) { println!("{}", self.id); } }
enum E { V(D), W(D) }
fn mk(n: i32) -> E { if n > 0 { E::V(D { id: n }) } else { E::W(D { id: 50 }) } }
fn main() { if let E::V(d) = mk(0) { println!("{}", 1); } else { println!("{}", 2); } println!("{}", 3); }
