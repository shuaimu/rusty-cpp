struct D { id: i32 }
impl Drop for D { fn drop(&mut self) { println!("{}", self.id); } }
enum E { V(i32), W(D) }
fn main() { let b = Box::new(E::V(4)); match *b { E::V(n) => println!("{}", n), E::W(_) => {} } let c = b; println!("{}", 9); }
