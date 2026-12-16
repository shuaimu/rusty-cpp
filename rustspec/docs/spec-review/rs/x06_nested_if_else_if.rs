fn f(x: i32) -> u8 { if x < 0 { 0 } else if x == 0 { 1 } else { 255 } } fn main() { println!("{}", f(-3)); println!("{}", f(0)); println!("{}", f(9)); println!("{}", f(9) + 1); }
