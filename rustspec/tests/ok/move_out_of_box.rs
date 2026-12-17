struct D {
    id: i32,
}

fn main() {
    let b = Box::new(D { id: 1 });
    let d = *b;
    println!("{}", d.id);
}
