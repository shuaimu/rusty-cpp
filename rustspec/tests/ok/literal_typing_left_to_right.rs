// An unsuffixed literal takes the type its position expects, i32 otherwise.
fn main() {
    let x: u8 = 200;
    let y = x + 55;
    println!("{}", y);
    let z: u64 = 18446744073709551615;
    println!("{}", z);
    let w = 2147483647;
    println!("{}", w);
    let b: Box<i64> = Box::new(9223372036854775807);
    println!("{}", *b);
}
