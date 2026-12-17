struct D { id: i32 }
impl Drop for D { fn drop(&mut self) { println!("{}", self.id); } }
enum E { V(D, i32, D), W }
fn main() { let x = E::V(D { id: 1 }, 5, D { id: 2 }); match x { E::V(a, n, b) => println!("{}", n), E::W => {} } println!("{}", 9); }
