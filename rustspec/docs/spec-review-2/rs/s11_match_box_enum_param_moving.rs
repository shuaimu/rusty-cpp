struct D { id: i32 }
impl Drop for D { fn drop(&mut self) { println!("{}", self.id); } }
enum E { V(D), W }
fn f(b: Box<E>) -> i32 { match *b { E::V(d) => d.id, E::W => 0 } }
fn main() { println!("{}", f(Box::new(E::V(D { id: 6 })))); }
