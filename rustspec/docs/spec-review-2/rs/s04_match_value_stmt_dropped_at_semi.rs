struct D { id: i32 }
impl Drop for D { fn drop(&mut self) { println!("{}", self.id); } }
enum E { V(D), W }
fn main() { let x = E::V(D { id: 1 }); match x { E::V(d) => d, E::W => D { id: 0 } }; println!("{}", 9); }
