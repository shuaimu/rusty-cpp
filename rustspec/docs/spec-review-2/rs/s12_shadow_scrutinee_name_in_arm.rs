struct D { id: i32 }
impl Drop for D { fn drop(&mut self) { println!("{}", self.id); } }
enum E { V(D), W }
fn main() { let x = E::V(D { id: 2 }); match x { E::V(x) => println!("{}", x.id), E::W => {} } println!("{}", 9); }
