fn main() {
    let x = 1;
    match x {
        1 => println!("{}", 1),
        1 => println!("{}", 2),
        _ => println!("{}", 3),
    }
}
