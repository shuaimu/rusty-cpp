struct D { id: i32 }
impl Drop for D { fn drop(&mut self) { println!("{}", self.id); } }
enum E { V(D) }
fn main() { let x = E::V(D { id: 1 }); match x { E::V(mut a) => { a.id = 5; } } println!("{}", 0); }
