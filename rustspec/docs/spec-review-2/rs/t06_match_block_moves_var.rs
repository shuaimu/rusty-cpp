struct D { id: i32 }
impl Drop for D { fn drop(&mut self) { println!("{}", self.id); } }
enum E { V(D), W }
fn main() { let x = E::V(D { id: 1 }); match { x } { E::V(d) => println!("{}", 5), E::W => {} } println!("{}", 6); }
