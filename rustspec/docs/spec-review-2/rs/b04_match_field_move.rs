struct D { id: i32 }
impl Drop for D { fn drop(&mut self) { println!("{}", self.id); } }
enum E { V(D), W }
struct S { e: E, d: D }
fn main() { let s = S { e: E::V(D { id: 2 }), d: D { id: 1 } }; match s.e { E::V(x) => println!("{}", 0), E::W => {} } println!("{}", 9); }
