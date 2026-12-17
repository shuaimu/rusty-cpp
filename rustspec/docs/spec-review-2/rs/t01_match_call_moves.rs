struct D { id: i32 }
impl Drop for D { fn drop(&mut self) { println!("{}", self.id); } }
enum E { V(D), W }
fn mk(n: i32) -> E { if n > 0 { E::V(D { id: n }) } else { E::W } }
fn main() { let a = D { id: 10 }; match mk(1) { E::V(d) => { println!("{}", 0); }, E::W => {} } println!("{}", 2); }
