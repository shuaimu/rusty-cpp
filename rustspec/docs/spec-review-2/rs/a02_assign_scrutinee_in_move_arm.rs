struct D { id: i32 }
impl Drop for D { fn drop(&mut self) { println!("{}", self.id); } }
enum E { V(D), W(D) }
fn main() { let mut x = E::V(D { id: 1 }); match x { E::V(d) => { x = E::W(D { id: 2 }); println!("{}", 0); }, E::W(_) => {} } println!("{}", 9); }
