struct D { id: i32 }
impl Drop for D { fn drop(&mut self) { println!("{}", self.id); } }
enum E { V(D, D), W }
fn main() { let x = E::V(D { id: 1 }, D { id: 2 }); match x { E::V(a, _) => println!("{}", 0), E::W => {} } println!("{}", 9); }
