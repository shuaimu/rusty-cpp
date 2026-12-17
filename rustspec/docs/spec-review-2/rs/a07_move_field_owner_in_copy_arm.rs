struct D { id: i32 }
impl Drop for D { fn drop(&mut self) { println!("{}", self.id); } }
enum E { V(i32), W }
struct S { e: E, d: D }
fn main() { let s = S { e: E::V(4), d: D { id: 1 } }; match s.e { E::V(n) => { let t = s; println!("{}", n); }, E::W => {} } println!("{}", 9); }
