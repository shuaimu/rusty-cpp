struct D { id: i32 }
impl Drop for D { fn drop(&mut self) { println!("{}", self.id); } }
enum E { V(D), W }
fn main() { let mut x = E::V(D { id: 1 }); match x { E::V(d) => { x = E::V(d); println!("{}", 0); }, E::W => {} } let y = x; println!("{}", 9); }
