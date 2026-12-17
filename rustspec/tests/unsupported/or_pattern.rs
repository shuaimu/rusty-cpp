fn main() {
    let x = 3;
    match x {
        1 | 3 => println!("{}", 1),
        _ => println!("{}", 0),
    }
}
