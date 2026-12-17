struct D { id: i32 }
impl Drop for D { fn drop(&mut self) { println!("{}", self.id); } }
enum E { V(D), W }
fn main() { let mut x = E::V(D { id: 1 }); let mut n = 0; loop { n += 1; match x { E::V(d) => { if n > 2 { break; } x = E::V(D { id: 10 + n }); continue; }, E::W => break } } println!("{}", n); }
