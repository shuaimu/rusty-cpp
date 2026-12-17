struct D { id: i32 }
impl Drop for D { fn drop(&mut self) { println!("{}", self.id); } }
enum E { V(D), W(i32) }
fn main() { let b = Box::new(E::W(3)); match *b { E::V(d) => {}, E::W(n) => { let c = b; println!("{}", n); } } println!("{}", 9); }
