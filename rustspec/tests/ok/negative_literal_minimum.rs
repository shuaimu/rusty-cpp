// `-` written directly before a literal makes a negative literal.
fn main() {
    let a = -2147483648;
    let b: i64 = -9223372036854775808;
    println!("{}", a);
    println!("{}", b);
    println!("{}", 3 - -2);
}
