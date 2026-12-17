struct D { id: i32 }
impl Drop for D { fn drop(&mut self) { println!("{}", self.id); } }
enum E { V(D), W }
fn main() { let x = E::W; match x { E::W => println!("{}", 0), _ => {} } let y = x; println!("{}", 9); }
