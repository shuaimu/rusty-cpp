struct D { id: i32 }
impl Drop for D { fn drop(&mut self) { println!("{}", self.id); } }
enum L { Nil, Cons(D, Box<L>) }
fn main() { let l = L::Cons(D { id: 1 }, Box::new(L::Cons(D { id: 2 }, Box::new(L::Nil)))); println!("{}", 0); }
