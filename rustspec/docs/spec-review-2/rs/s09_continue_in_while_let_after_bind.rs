struct D { id: i32 }
impl Drop for D { fn drop(&mut self) { println!("{}", self.id); } }
enum E { V(D), W }
fn main() { let mut n = 0; while let E::V(d) = (if n < 3 { E::V(D { id: n }) } else { E::W }) { n += 1; if n == 2 { continue; } println!("{}", 100 + n); } println!("{}", 9); }
