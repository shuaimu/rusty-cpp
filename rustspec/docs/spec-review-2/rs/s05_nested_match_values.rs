struct D { id: i32 }
impl Drop for D { fn drop(&mut self) { println!("{}", self.id); } }
enum E { V(D), W }
fn mk(n: i32) -> E { E::V(D { id: n }) }
fn main() { match mk(1) { E::V(a) => match mk(2) { E::V(b) => println!("{}", 0), E::W => {} }, E::W => {} } println!("{}", 9); }
