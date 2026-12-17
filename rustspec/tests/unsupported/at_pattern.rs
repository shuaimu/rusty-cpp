fn main() {
    let x = 3;
    match x {
        n @ 3 => println!("{}", n),
        _ => println!("{}", 0),
    }
}
