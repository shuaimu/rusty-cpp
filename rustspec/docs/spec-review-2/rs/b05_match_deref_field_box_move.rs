struct D { id: i32 }
impl Drop for D { fn drop(&mut self) { println!("{}", self.id); } }
enum E { V(D), W }
struct S { b: Box<E> }
fn main() { let s = S { b: Box::new(E::V(D { id: 2 })) }; match *s.b { E::V(x) => println!("{}", 0), E::W => {} } println!("{}", 9); }
