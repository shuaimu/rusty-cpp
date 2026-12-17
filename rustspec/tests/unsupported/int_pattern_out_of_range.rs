fn main() {
    let x: u8 = 44;
    match x {
        300 => println!("{}", 1),
        _ => println!("{}", 2),
    }
    let y: i32 = -2147483648;
    match y {
        2147483648 => println!("{}", 3),
        _ => println!("{}", 4),
    }
}
