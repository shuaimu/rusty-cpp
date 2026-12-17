struct D { id: i32 }
impl Drop for D { fn drop(&mut self) { println!("{}", self.id); } }
enum E { V(D), W }
fn main() { let x = E::W; if let E::V(d) = x { println!("{}", 1); } else { let y = x; println!("{}", 2); } println!("{}", 3); }
