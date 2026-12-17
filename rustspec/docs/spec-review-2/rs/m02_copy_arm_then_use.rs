struct D { id: i32 }
impl Drop for D { fn drop(&mut self) { println!("{}", self.id); } }
enum E { V(i32, D), W }
fn main() { let x = E::V(3, D { id: 1 }); match x { E::V(n, _) => println!("{}", n), E::W => {} } let y = x; println!("{}", 9); }
