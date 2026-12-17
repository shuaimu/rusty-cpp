struct D {
    id: i32,
}

impl Drop for D {
    fn drop(&mut self) {
        println!("{}", self.id);
    }
}

fn main() {
    let b = Box::new(Box::new(D { id: 1 }));
    let d = **b;
    println!("{}", d.id + 10);
    let c = Box::new(D { id: 2 });
    let e = *c;
    println!("{}", 20);
}
