struct S { a: i32, b: i32 }
fn main() { let mut x = 1; let s = S { b: x, a: { x = 5; x } }; println!("{}", s.a); println!("{}", s.b);
  let t = S { b: { println!("{}", 1); 1 }, a: { println!("{}", 2); 2 } }; println!("{}", t.a); }
