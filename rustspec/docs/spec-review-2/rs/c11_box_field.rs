struct S { a: i32 }
fn main() { let mut b = Box::new(S { a: 1 }); b.a *= 7; println!("{}", b.a); }
