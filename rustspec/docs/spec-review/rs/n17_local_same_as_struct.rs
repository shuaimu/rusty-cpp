struct S { a: i32 } fn main() { let S = 5; let t = S { a: S }; println!("{}", t.a); }
