// Division truncates toward zero; the remainder has the dividend's sign.
fn main() {
    println!("{}", -7 / 2);
    println!("{}", 7 / -2);
    println!("{}", -7 % 3);
    println!("{}", 7 % -3);
    println!("{}", -7 % -3);
    let a: i64 = -9;
    println!("{}", a % 4);
}
