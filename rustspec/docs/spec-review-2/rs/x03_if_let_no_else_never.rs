struct D { id: i32 }
impl Drop for D { fn drop(&mut self) { println!("{}", self.id); } }
enum E { V(D), W }
fn f(x: E) -> i32 { if let E::V(d) = x { return d.id; } 0 }
fn main() { println!("{}", f(E::V(D { id: 3 }))); println!("{}", f(E::W)); }
