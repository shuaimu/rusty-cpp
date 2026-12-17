fn main() {
    let x = 3;
    match x {
        1..=5 => println!("{}", 1),
        _ => println!("{}", 0),
    }
}
