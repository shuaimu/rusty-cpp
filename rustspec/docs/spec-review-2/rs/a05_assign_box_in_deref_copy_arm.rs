struct D { id: i32 }
impl Drop for D { fn drop(&mut self) { println!("{}", self.id); } }
enum E { V(i32), W(D) }
fn main() { let mut b = Box::new(E::W(D { id: 1 })); match *b { E::V(n) => {}, E::W(_) => { b = Box::new(E::V(5)); println!("{}", 0); } } println!("{}", 9); }
