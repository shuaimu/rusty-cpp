struct D { id: i32 }
impl Drop for D { fn drop(&mut self) { println!("{}", self.id); } }
enum E { V(D), W }
fn mk(n: i32) -> E { if n < 3 { E::V(D { id: n }) } else { E::W } }
fn main() { let mut i = 0; while let E::V(d) = mk(i) { let z = D { id: 50 + i }; i += 1; } println!("{}", 9); }
