struct D { id: i32 }
impl Drop for D { fn drop(&mut self) { println!("{}", self.id); } }
enum E { V(D), W(D) }
fn main() { let mut x = E::V(D { id: 1 }); x = match x { E::V(d) => E::W(d), E::W(d) => E::V(d) }; println!("{}", 0); match x { E::W(d) => println!("{}", d.id), E::V(d) => {} } println!("{}", 9); }
