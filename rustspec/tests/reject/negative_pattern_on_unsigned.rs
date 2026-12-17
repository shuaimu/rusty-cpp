fn main() {
    let x: u8 = 0;
    match x {
        -0 => println!("{}", 1),
        _ => println!("{}", 2),
    }
}
