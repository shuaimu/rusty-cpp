// The else branch expects the then branch's type.
fn main() {
    let c = false;
    let x = if c { 5u8 } else { 250 };
    println!("{}", x);
    let y: i64 = if c { 1 } else { -1 };
    println!("{}", y);
}
