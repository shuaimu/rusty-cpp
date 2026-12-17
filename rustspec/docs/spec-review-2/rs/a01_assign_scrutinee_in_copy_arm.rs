struct D { id: i32 }
impl Drop for D { fn drop(&mut self) { println!("{}", self.id); } }
enum E { V(D), W }
fn main() { let mut x = E::V(D { id: 1 }); match x { E::V(_) => { x = E::W; println!("{}", 0); }, E::W => {} } println!("{}", 9); }
