struct D { id: i32 }
impl Drop for D { fn drop(&mut self) { println!("{}", self.id); } }
enum E { V(D, D, D) }
fn main() { let x = E::V(D { id: 1 }, D { id: 2 }, D { id: 3 }); match x { E::V(a, b, c) => println!("{}", 0) } println!("{}", 9); }
